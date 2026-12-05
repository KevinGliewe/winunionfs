# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version numbers follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### After the release of 0.2.0

- The tag `v0.2.0` made the first release on GitHub; the release job passed in its first run.
  A dry run of the install line against that release worked in Windows PowerShell 5.1 and
  PowerShell 7 (download, checksum, start of the downloaded program; nothing installed).
  REQ-REL-03 is Verified. Still not tried: a real install from GitHub with a change of the
  PATH, and the WinFsp setup on a machine without WinFsp.

### Documentation

#### Changed

- `README.md` is short now (180 lines, was 440): what WinUnionFs is, the install line, a
  picture of the layers, how copy-up, whiteouts and the delete journal work, a recorded demo
  session, uses, the command line, measured numbers, a comparison, one list of status and
  limits, and the licence. Each limit is said once.

#### Added

- `docs\DEVELOPMENT.md`: the developer text of the old README, tidied, with its facts kept:
  prerequisites, build, mount with the scripts, the check and the test suites (section
  "Test"), release files and installer tests, the installer details, requirements and
  progress, the state of the milestones, the words used in `docs\`, and the full list of
  known limits. `tests\system\README.md` and `strictdoc_config.py` point there now.

## [0.2.0] - 2026-12-05

The first release. Version 0.1.0 (at the end of this file) was the baseline of 2026-12-03; it
was never released.

### Release package, CI release and installer

#### Added

- `tools\package.ps1`: makes `dist\winunionfs-<version>-windows-x64.zip` (the program,
  LICENSE, README.md, CHANGELOG.md, install.ps1, uninstall.ps1, THIRD-PARTY-LICENSES.txt) and
  `SHA256SUMS.txt`. The version comes from `Cargo.toml`; `-VersionSuffix` marks builds that
  are not a release, `-ExpectTag` checks a release tag. The zip has a fixed file order and fixed time stamps.
  The program is always `winunionfs.exe` in the zip. An output folder that holds a source
  file (such as the repository root) is refused.
- `install.ps1`: installs a release for the current user with one line
  (`irm .../install.ps1 | iex`), in Windows PowerShell 5.1 and in PowerShell 7. It checks
  WinFsp and starts its official setup (pinned SHA-256, Windows asks for consent) when it is
  missing, checks the SHA-256 of the zip, copies the files to
  `%LOCALAPPDATA%\Programs\WinUnionFs` and adds that folder to the PATH of the user.
  Parameters: `-Version`, `-InstallDir`, `-NoPathChange`, `-SkipWinFsp`, `-DryRun`, `-Force`,
  `-BaseUrl`, also as `WINUNIONFS_INSTALL_*` environment variables. It unpacks the zip without
  a script module (so it also works when the execution policy is Restricted), accepts only
  plain file names from the zip, refuses install folders that are network or device paths, go
  through a link, contain `;` or `%`, or that other accounts may change, never writes through
  a link it finds at its temp names, keeps the WinFsp setup locked from the check until the
  setup ends, and writes its manifest first, so that a rerun or `uninstall.ps1` can finish
  after a crash. Under `irm | iex` it never calls `exit` and sets `$LASTEXITCODE`. Each script
  is one statement, so a download that was cut off runs nothing. Under `irm | iex` it reads its
  options only from the `WINUNIONFS_INSTALL_*` variables, and the settings of the calling
  session (default parameter values, WhatIf, Confirm, the preferences of the message streams)
  do not steer it. An empty `-InstallDir` is refused.
- `uninstall.ps1`: removes only the files that the installer lists in its manifest, the empty
  folder and the PATH entry of the install folder (never another entry). It never removes
  WinFsp.
- `tests\install\run.ps1` and `unit.ps1`: test the package and the installer locally against a
  web server on 127.0.0.1, in both PowerShell versions, without administrator rights and
  without a change of the machine (122 checks, about 2 minutes).
- `THIRD-PARTY-LICENSES.txt` and `tools\licenses.ps1`: the copyright and licence notices of
  the Rust standard library and of the 34 crates that the program reaches through normal
  dependencies (MIT, Apache-2.0 and similar; `winfsp` and `winfsp-sys` are GPL-3.0 and point
  to `LICENSE`). The script makes the file from `cargo metadata` and the licence files of the
  crates, and stores each text once. A linked crate without a licence file stops it, unless the
  script has a note for that crate. The file has no path and no date, so it is the same on
  every machine. Git tracks it, and the release zip has it as its seventh file.
  `tools\licenses.ps1 -Check` fails when the file is missing or not up to date. `tools\check.ps1`
  runs it as the new step `licenses` (`tools\progress.py` knows it as an automated check), CI
  runs it before the package step, and `tools\package.ps1 -ExpectTag` runs it before it makes a
  release package. The part for the Rust standard library has the notices of std itself, of its
  parts with other licences (the Unicode tables of core, code from LLVM) and of the crates that
  std links (hashbrown, rustc-demangle, cfg-if, windows-link), as `COPYRIGHT-library.html` of
  the Rust toolchain lists them; their licence texts are in `tools\licenses-std`. The script
  stops when `rust-toolchain.toml` names another Rust version, so that this part is checked
  again. The script finds the licence files in every culture (also tr-TR), names a BOM or CRLF
  line ends in a changed file, and says plainly that it needs PowerShell 7.
- `tests\install\run.ps1`: P6 (the file in the zip equals the tracked file), P7 to P14 (the
  licence check passes on the tree, also with the culture tr-TR, and fails on changed copies of
  the file, also with CRLF or a BOM, on a fake crate without a licence file, on another Rust
  version and in Windows PowerShell 5.1), P3b (a release package runs the licence check) and
  I23 (an upgrade from a release without the file to one with it, back to the release without
  it, then the uninstall).
- CI: every push and pull request also packages and runs the installer tests, and keeps the
  zip, `SHA256SUMS.txt` and `install.ps1` as the workflow artifact `release-files`. A tag
  `v<version>` makes a GitHub release with these files. The actions are on their current major
  versions. Its first run on GitHub (2026-12-04, after the repository became public) passed
  every step; the release job did not run in it (it runs only for a tag).
- `tools\check.ps1 -System` has the new step `install`, which runs the installer tests with the
  release build of the same call. `tools\progress.py` knows it as the automated check
  `install`.
- Requirements REQ-REL-01 to REQ-REL-03 and REQ-INST-01 to REQ-INST-07. REQ-INST-05 (uninstall),
  REQ-INST-06 (dangerous install folders) and REQ-INST-07 (dry run) are Verified by the step
  `install`; the others are Implemented, because a part of each needs GitHub, the WinFsp setup
  or a test that does not exist yet. ISSUE-15 and ISSUE-16 are In progress.

#### Changed

- The version is 0.2.0 (`Cargo.toml`, `Cargo.lock`), the first release. The change log listed
  0.1.0 with a date as if it were a release; its heading now says that it was the baseline and
  was never released. The examples of `-Version` (README, `install.ps1`) and `-ExpectTag`
  (`tools\package.ps1`) use 0.2.0.
- `tools\package.ps1 -ExpectTag` compares the tag with exact case: `V0.2.0` now fails, because
  `install.ps1` asks for `.../download/v<version>/...`.
- The README no longer says that there is no release; it names 0.2.0 as the first release.
- After an audit of the repository before it became public (private data, secrets, licences,
  the CI workflow, the public texts; nothing had to be removed): the README starts with a plain
  warning that this is early software, explains the words "gate", "fault build", "teeth" and
  "the lab", lists PowerShell 7 and the real use of Python as prerequisites, says how to stop the
  program, and credits WinFsp. The installer names the licence of WinFsp before it starts the
  WinFsp setup. The usage text no longer points to source files. `.gitignore` also blocks key
  files, `.env` files and local tool settings.
- CI: the test results are uploaded (the folder `.work` counts as hidden for the upload action),
  the Rust toolchain of `rust-toolchain.toml` is installed with `rustup toolchain install`, the
  jobs have time limits, and the WinFsp setup writes a log.

#### Known limits

- Not tested anywhere yet: the workflow on GitHub and its release job, a download from
  github.com, the real WinFsp setup step (the consent prompt of Windows), a real change of the
  PATH of the user, and the roll-back after a failed copy. The releases are not signed; the
  checksum proves only that the download is complete (ISSUE-15).
- Under `irm | iex`, a calling session can still disturb the installer with a function or an
  alias that has the name of a built-in command (for example `Join-Path`), or with a variable
  that has the AllScope option. `-?` prints no help. Some malformed `-InstallDir` values give
  an unclear message. The first two need code or variables that the calling session made
  itself; the others end with an error or do nothing.

### Findings of the confirmation of the final round of M1

Two confirmers examined the final round. What was fixed:

#### Added

- RK2 of `random_kill.py` has 16 directed rounds (was 10), and `tools\test.ps1 -KillPoints` has
  the default 48 (was 42). The new rounds 43 to 48 kill a move of a pending delete just BEFORE
  the move, after its `A` line: a write, a write to the named stream, a case-only rename and a
  rename of a lower-only file, and the rename of an emptied lower-only folder, at
  `copyup.after-temp`; that folder also at `rename.after-whiteout`. A confirmer's fault build
  that writes the final `I` line (only the new identity) before the move of a copy-up passed the
  kill suite in 3 of 3 runs (the unit tests and CW15 found it). Round 43 now finds it.
- DS2 has new rules. The start: `tools\test.ps1` records the time when the first mount suite
  starts and whether the reader ran then, and DS2 compares it with the start time in the
  reader's own statistics (before, a flag that was always true; a reader started at the suite
  `crash` passed). The statistics must name the PID of the reader and a start not more than 5 s
  before `test.ps1` started it, and the record must have its stop time. The settings: the reader
  writes its roots, skip list, mode, hold time, threads and `--watch-new-only` into its
  statistics, and DS2 requires the repository folder and the settings of DS1 (before, a reader of
  `.work` passed). The walk: the reader counts the names of its last full walk that it listed,
  opened and failed; DS2 requires that each listed name was opened or failed, and that the walk
  listed at least 90 % of the names that the same walk lists after the run (before, a reader that
  opened only the top level passed). The probe: after the last suite `test.ps1` makes a new file
  in `.work\results`, waits until the reader reported and opened it, and removes it; DS2 requires
  the probe in the reader's events, a batch of change events after it, and a holder that took a
  new name after it (before, a watcher that went deaf after 90 s passed). So the path "open each
  new name at a change event" now runs once in every run of all suites.
- A failed DS3 gives its count of names per reason.
- A second confirmer built 6 more fault builds. The gate found 4 of them (the kill suite 2 in 3
  of 3 runs and 1 in 1 of 3 runs; unit tests and CW3 the rest). No check found the other two:
  a rename with replace that closes the pending delete of its target before the move, and a
  folder delete that drops the markers below the folder before it writes the whiteout of the
  folder. Each has a unit test now
  (`a_replaced_target_keeps_its_pending_delete_until_the_move`,
  `kill_before_the_whiteout_of_a_folder_keeps_the_markers_below`), and the second one a new
  crash point, `delete.before-whiteout`. Each test fails with its fault build. The unit suite
  has 134 tests (was 132).
- Self-test: P15 finds branch folders that only the change events saw; P16 has 15 more cases
  for the new DS2 rules; P17 checks the counts of the last walk and the settings, a new folder
  turned into a junction 0.6 s later (a second events line with the link bit), and a rename
  inside the tree (a line for the new name); P18 checks the command line of the reader
  (settings, root, `--parent-pid`), `Set-ReaderFirstMountSuite` and `Invoke-ReaderProbe`. The
  self-test has 134 checks (was 111) and takes about 55 s.

#### Changed

- ISSUE-24 stays Verified, with a narrower claim: the teeth rule now names its list of 37 fault
  builds (30 of the final round, 7 new ones: at each place of an `A` line, the intent written
  with only the new identity before the move). With the 48 rounds the suite found each of the 7
  in 3 of 3 runs (the confirmer's build, the same as E1, was missed by the 42 rounds); RK1 found
  none of them. The unchanged build passed 3 of 3 runs. Rounds 1 to 42 did not change, so the
  results of the 30 older builds still hold; they were not run again.
- ISSUE-29 stays Verified. Teeth of the new DS2 rules, full runs in a clone: DS2 failed for a
  reader started at the suite `crash` (also with the record forced to say it ran), a reader of
  `.work`, a watcher that went deaf after 90 s, walk holders that open only the top of the
  tree, and a walker that lists only the top of the tree; the unchanged run passed. The
  self-test failed for each of 16 script mutations (one, a longer skip list, only after its
  check was fixed in this round).
- M1 stays done: all 17 items are Verified.
- The suite `kill` with the 48 rounds: the unchanged build passed 6 of 6 runs in 50.0 to 57.0 s
  (3 in a clone, 3 in the main checkout). One run with 250 kills passed: 0 violations and 0
  errors before a kill, 48 of 48 RK2 rounds at their crash point (193.8 s).

#### Fixed

- Two TAB characters in the VERIFICATION of ISSUE-24, where `tools\test.ps1` was meant.
- "48 of 50 script mutations" said 50 where it meant 50 runs: it was 48 of 49 mutations (the
  50th run was the unchanged baseline).
- The time of the suite `kill` in the texts: about 50 to 55 s now with 48 rounds.
- Stale texts: the round count in the milestone history (48 since the confirmation), the run
  times of the full check in the README (226 and 229 s), and the sentence that the probe file is
  the only new name below the repository in a gate run (`.work\results\unit-output.txt` is
  one too).

### Final round of M1: ISSUE-24 and ISSUE-29 are Verified, M1 is done

#### Added

- DS2 also fails when the reader's walk opened its last folder or file more than 30 s before
  the end of the last suite, or opened none, or when a change-event name was queued more than
  30 s after the reader's holders took the last one. `disturb.py` writes these times to its
  statistics. Before, DS2 passed for a reader that stopped opening names while its walk went on
  (2 runs in a clone).
- Self-test P17 (`disturb.py` on scratch trees: a missing folder, `--skip` for change events,
  `--watch-new-only`, the new times) and P18 (`Start-Reader` and `Stop-Reader`); P15 and P16 have
  8 more cases. The self-test has 111 checks (was 94) and takes about 48 s. Of 49 script
  mutations (50 runs with the unchanged baseline) it caught 48; the one it missed (no
  `Stop-Reader` call in `test.ps1`) fails a real run's DS2.

#### Changed

- `New-ReaderRecord`, `Start-Reader` and `Stop-Reader` moved from `tools\test.ps1` to
  `tools\common.ps1`, with the same logic, so that the self-test can call them.
- ISSUE-24 is Verified (see the section below). On a quiet machine the suite `kill` with the
  gate defaults passed 5 of 5 runs in 42.4 to 43.2 s. One run with 250 kills and
  the 42 rounds had 0 violations and 0 errors before a kill.
- ISSUE-29 is Verified. In the main checkout `tools\check.ps1 -System` printed CHECK PASSED twice
  in a row, with DS1, DS2 and DS3 passed (the reader: 7 walks, about 5200 folders and 12600 files
  opened, 0 failed opens, 163 and 167 change events). The teeth runs are in ISSUE-29.
- M1 is done: all 17 items are Verified (see `docs\04_milestones.sdoc`).

#### Known limits (written down, not fixed)

- The reader is not harmless for the owner. While it runs, a save that renames a temp file over
  a file of the repository can fail with "access denied": 15 of 400 in a clone with a walk about
  every second, 0 of 400 without the reader. Cargo and git had no failure. This corrects the
  "Fixed" entry about saves in the confirmation section below: only the open at a change event
  was removed, the walk still holds each file for 20 ms.
- A kill of a run of `tools\test.ps1` that was not started with `pwsh -File` can leave the union
  of the running suite mounted (seen once, still mounted after 30 s).
- In a normal run of all suites the reader opens no name at a change event, because the run
  makes no new name below the repository outside `target`. That path was exercised only in runs
  with planted names. (Closed in the confirmation round above: the probe file runs that path in
  every run of all suites.)

### The teeth of the random-kill gate, measured for every journal line (ISSUE-24)

#### Added

- RK2 of `random_kill.py` has 10 directed rounds (was 5), and `tools\test.ps1 -KillPoints` has
  the default 42 (was 37). New rounds, each with a pending delete: 38, a write to a named stream
  of a lower-only file, killed at `copyup.after-place#1`; 39, a case-only rename of a lower-only
  file, at `copyup.after-place#1`; 40, a rename of a file in upper and lower, at
  `rename.after-move#1`; 41 and 42, the rename of an emptied lower-only folder, at
  `copyup.after-place#1` and at `rename.after-move#1`. Round 33 (a lower-only file renamed) now
  ends at `copyup.after-place#1` (was `rename.after-copyup#1`). A directed round can now also
  delete folders (`rmdir`) and hold a pending delete on a folder. The suite `kill` with the gate
  defaults took 40 to 50 s per run on a loaded machine (37 rounds: 36 to 41 s).
- Unit tests `the_journal_follows_a_pending_delete_through_each_move` (the `A` and `I` lines of a
  pending delete after a copy-up, a copy-up through a named stream and a case-only rename of an
  upper file) and `repair_keeps_a_folder_that_is_not_empty_any_more` (the repair keeps a folder
  that got a lower child by hand after the kill).

#### Changed

- ISSUE-24 is Verified. 30 fault builds of 0db060e, one change each: every place where an `A`
  line is written before a move, with the line left out and with the line written after the
  move, and 14 other parts of M1 fixes. With the 37 rounds, the gate missed 9 builds in 3 of 3
  runs (an `A` line written after the move of a stream copy-up, of a copy-up under the old name
  in a rename, of the move to the new name; both faults for the folder of a pending delete, for
  the move of a folder to its new name, and for a case-only rename of a lower file). With the 42
  rounds it finds each of the 25 builds with an effect after a kill in 3 of 3 runs, and the
  unchanged build passed 5 of 5 runs. Four of the five builds without an effect after a kill fail
  the new unit tests; for the fifth no test can tell it apart (details in ISSUE-24).

#### Fixed

- The note about the renamed IDs below named `docs\03_issues.sdoc` and `tools\test.ps1` with
  broken characters.

### The IDs `OPEN-NN` are now `ISSUE-NN`

#### Changed

- The items of the former document "open items" keep their ID after they are done, so the
  prefix `OPEN` was wrong for most of them. Each `OPEN-NN` is now `ISSUE-NN` with the same
  number; the STATUS field says whether an issue is still open. This changelog uses the new
  form for old entries too; older commit messages keep `OPEN-NN`.
- `docs\03_open_items.sdoc` is now `docs\03_issues.sdoc` (title "WinUnionFs issues").
- Names made from the old ID changed with it: the switch `-Open23` of `tools\test.ps1` and
  `tools\check.ps1` is `-Issue23`, `--open23` of `random_kill.py` is `--issue23`, the violation
  class `open23` is `issue23`, and the unit tests `open23_*` are `issue23_*`.

### Findings of the confirmation of the close-out round of M1

Two confirmers examined the close-out round. What was fixed:

#### Added

- Crash point `copyup.after-place`: inside the move of a copy into place (`place_tmp`, and the
  move of the folder of a pending delete), right after the move. A build that writes the `A`
  line of a pending delete after the move instead of before it (fault C6 of the confirmer)
  passed every test of the gate; it now fails the unit test
  `a_pending_delete_survives_a_kill_while_its_entry_moves` and RK2.
- RK2 directed rounds 36 and 37: a pending delete copied up by a write, killed at
  `copyup.after-place#1`; a pending delete (no change) of a file in upper and lower, killed in
  its Cleanup at `delete.after-whiteout#1`. Round 37 finds a delete that removes the upper entry
  before the whiteout (C4) and an intent that is closed before the delete is done (C8, the
  real form of F17). `tools\test.ps1 -KillPoints` has the default 37.
- `disturb.py --watch-new-only` (used by the reader of a run of all suites): a change event
  opens only a name that no walk has listed. The reader no longer opens names below the
  `--skip` folders (`.git`, `.venv`, `target`) at a change event.
- Self-test: P15 also finds the lock file of a test place and union folders below `.work\tp`
  and `.work\runs`; P16 has 8 more cases for the new DS2 and DS3 rules.

#### Changed

- Every directed round of RK2 starts on fresh branches (before: only the first).
- RK2 fails when a round does not end at its crash point (before, such a round passed and was
  only counted). A violation in a directed round fails also with `-Issue23 expected`.
- The old directed round 36 (two deletes, killed in the Cleanup of the second) is gone. Its
  teeth against F17 came from a crash point that the F17 build itself added; without that
  point it did not find the fault (C8 of the confirmer).
- DS2 also fails when the reader opened nothing or failed most opens, saw no change event,
  had an ended thread, wrote its last statistics more than 15 s before the end of the last
  suite, or finished its last walk long before it. A walk counts only when the repository
  folder could be listed. The reader ends itself with exit code 3 when one of its threads
  ends.
- DS3 also fails when the reader's events file is missing or shorter than its count of new
  names.
- ISSUE-24 and ISSUE-29 went back to Implemented in this confirmation, and M1 was not done then.
  The final round (above) set both to Verified again.

#### Fixed

- `tools\test.ps1` stopped the launcher process of the reader by its PID and name only; it now
  also compares the start time.
- A stop of `tools\test.ps1` with Ctrl+C (or a stop of the pipeline) in a session that goes on
  left the reader running and the test place locked; the reader is now stopped and the lock
  released in a `finally` block.
- The reader made saves fail that rename a temp file over a file of the repository, and cargo's
  renames in `target\debug\incremental`, because it opened every changed name for 20 ms. (Only
  partly fixed: the walk still makes a few such saves fail; see the final round above.)

### Close-out round of M1: the reader in the gate (ISSUE-29) and the split of REQ-FMT-05

#### Added

- `tools\test.ps1 -Suite all` (and so `tools\check.ps1 -System`) starts a reader before the
  first suite: `disturb.py` on the repository tree with the settings of DS1 (it walks the tree
  and opens each new or changed name for 20 ms; it only reads; since the confirmation, see
  above, it opens at a change event only new names). It runs in the kill-on-close job of
  `test.ps1` when that was started with `pwsh -File`, ends with it (`--parent-pid`), and writes its statistics and the new names
  it saw to `<test place>\reader`. After the last suite `test.ps1` ends it by its PID.
  `disturb.py` got `--events`, `--parent-pid` and more statistics. It no longer stops when the
  rewrite of its statistics file fails (a rename over a file that another handle has open); in
  a teeth run with the test place inside a repository clone the reader died after 7 s, most
  likely for this reason (its error output was not kept then; `test.ps1` now keeps it in
  `<test place>\reader\reader.err`, and DS2 names it).
- Check DS2 (suite `disturb`, ISSUE-29): passes only when the reader started before the first
  mount suite, still ran after the last one, finished at least one full walk, and every other
  check of the run passed. A reader that died or never started is a FAIL.
- Check DS3 (suite `disturb`, ISSUE-29): nothing of a test union is below the repository after
  the run (metadata folder, journal, markers, run and place markers, state files and logs of
  test mounts, branch folders, folder links). It reads the reader's new names and walks the tree
  after the run.
- `tools\test.ps1 -NoReader`: a run of all suites without the reader; DS2 and DS3 are then
  skipped, and such a run does not prove ISSUE-29. `tools\check.ps1` never uses it.
- Self-test P15 (the DS3 rules on prepared trees) and P16 (the DS2 verdict on prepared
  records); the self-test had 83 checks then (94 after the confirmation).
- REQ-FMT-06: the sentence about the earlier C++ program ("The file shall not disturb the
  earlier C++ program, and an intent shall never be applied after the C++ program has mounted
  the branches.") moved there from REQ-FMT-05, with its test FX3 (milestone M0, Implemented:
  the gate cannot run the C++ program). Decision of the lead.
- Unit tests for the parts of REQ-FMT-05 that had no test: the exact bytes of the writer, the
  cut-back by a rename, the place of the journal and its delete sharing through the union, a
  damaged journal at mount time, an unknown line form. CW14 also checks the journal of the
  running exe (place, `I` and `D` lines, a delete from outside fails).

#### Changed

- ISSUE-29 and REQ-FMT-05 are Verified (numbers in their COMMENT).

### Close-out round of M1: the random-kill gate (ISSUE-24)

#### Changed

- RK2 of `random_kill.py` has 4 directed rounds after its 32 rounds, and `tools\test.ps1
  -KillPoints` had the default 36 (was 32; 37 since the confirmation). A directed round starts on fresh branches; one
  thread makes fixed changes, and the round ends at a fixed crash point, so it is the same in
  every run: a pending delete renamed through its handle (killed after the copy-up and after the
  whiteout of the old name), a pending delete renamed with replace over another file (killed
  before the move), and two deletes (killed in the Cleanup of the second). The suite `kill` with
  the gate defaults takes about 30 s.
- ISSUE-24 is Verified. Fault builds of 0d3f8ba, 3 gate runs each: the suite now finds the 12
  builds that take out an M1 fix with an effect after a kill, 3 of 3 runs each. Before, it found
  the missing `A` line before the copy-up under the old name in a rename in 1 of 3 runs, the
  missing file ID check of the repair in 0 of 3, and an intent closed before its delete was
  complete in 2 of 3. (Correction from the confirmation: that last build added a crash point of
  its own, and only that point let round 36 find it; see the section above.) Three more fault
  builds take out parts of M1 fixes that change no view
  after a kill; no kill test can find them (details in ISSUE-24).

### Findings of the second M1 check round

#### Added

- CW18 in `crash_windows.py`: `--test-crash-at NAME#N` with N = 2 and 3. The first N-1 hits of
  the point pass while the process runs; the N-th hit ends it with exit code 99. Two builds with
  a wrong count (the first hit ends the process; one hit too late) fail it. Before, no linked
  test of REQ-CRASH-05 used `NAME#N`.
- X10 also checks the calls directly below a hiding file: a create, a new folder and a rename
  to it fail, and nothing is made.
- Self-test P14 also checks a record that names another winunionfs exe (the PID and the start
  time match): `unmount.ps1` leaves the process alone, keeps the record and exits with 1. The
  20 mutations of the first check round, run again against the self-test: 17 caught before this
  check, 18 after it. The two that pass (M14, M19) look equivalent; that is not proven.

#### Changed

- ISSUE-31 and this change log said "path not found, as on NTFS" for every path below a hiding
  file. Directly below the file, 6 of 22 probed calls give another error than NTFS (267 or 123
  where NTFS gives 3 or 267). WinFsp makes these codes itself: the calls never reach the Open
  or Create callback of the union. The texts now say so.
- A comment in `tools/coverage.ps1` had a TAB character in a path.

### Findings of the first M1 check round

Independent checkers examined commit 32b8acc. What was fixed:

#### Fixed

- A write through an Open of the main file that raced with a copy-up through a named stream
  lost the stream data: the Open looked the name up before the copy-up and registered its node
  after it, so the node still named the lower file, and its first write copied the lower file
  over the upper copy. Now a copy-up of a main file uses the upper file when one is there
  already (unit test `issue23_stream_write_survives_an_open_that_raced_with_the_copy_up`; it
  failed on 32b8acc).
- A failed delete in the mount-time repair logged its error through a call that loads the
  WinFsp DLL; a unit test that reached it stopped the whole test program with 0xC06D007E. It now
  logs the error without that call (unit test `a_repair_whose_delete_fails_keeps_the_file`).
- ISSUE-31 also covered a deeper case: a file of a higher branch two levels above the path
  (upper folder `y\z`, first lower file `y`, second lower `y\z\k.txt`). The fix walks down from
  the top, so it covers any depth; the statement of ISSUE-31 now names this case.
- `tools/unmount.ps1` refused a union that `mount.ps1` had started through an 8.3 path of the
  exe, deleted its record and exited with 0, so the union stayed mounted and nothing said so.
  It now compares the final paths of the exe (long names, links resolved). A record without a
  start time (an older `mount.ps1`) keeps its record; the script prints how to stop the process
  and exits with 1, and `test.ps1` then keeps the old run folder. A PID with another start time
  is a reused PID: left alone, its record removed.
- `tools/selftest.ps1` missed 9 of 20 single protections taken out one at a time. New checks:
  P10 (a record without a start time), P11 (an 8.3 exe path), P12 (the rules of the old run
  tree), P13 (the lock comes before the build), P14 (`mount.ps1` and `unmount.ps1` as a pair on
  a folder mount). A killed self-test left its child processes and its scratch folder: it now
  runs in a kill-on-close job and removes the scratch folders of killed self-tests.
- `random_kill.py`: an error before a kill (for example a refused rename) was only printed; it
  now fails RK1 or RK2. The RK2 rounds at `copyup.after-move` now always end in the copy-up of
  an entry with a pending delete, so RK2 finds a missing `A` line before that copy-up (before it
  missed it in 3 of 3 gate runs). "Kills while a SetDelete was pending" counts kills, not
  threads. RK2 reports SKIP, not PASS, when no RK2 round ran. The header said the repair kill
  waits 0 to 4 ms; the code waits 0 to 1.5 ms.
- Unit tests that could not fail: the journal cut-back to 0 bytes never ran in a test (the test
  kept an intent open), and an `A` line for a closed number was not checked on disk. The tests
  now check both on disk.

#### Added

- Unit tests from the checkers: `union::gap_tests` (8: copy-up keeps attributes and times, also
  of a folder; a late handle on a lower file is read-only; a folder renamed over a lower file
  hides a deeper lower folder; the deeper ISSUE-31 case; the journal cut to 0 bytes; the repair
  ignores a stream path and keeps a file whose delete fails), `union::prop_tests` (2000 random
  layouts against a model of the merged view), 6 more ISSUE-23 tests in `union::crash_tests`
  (more moves of a pending delete, a rename over a lower target, a failed rename, hand-made
  identities, the stream race above, a stress test of the lock order) and one in the journal
  tests (the byte count through many cut-backs). 125 unit tests pass; 2 more are ignored on purpose: one shows the gap of ISSUE-27 (a
  pending folder delete is lost when a new child came and went before a kill), one a hand-made
  journal line that the union never writes.
- The journal tests moved to `src/journal/tests.rs`, so the coverage of `src/journal.rs` counts
  only the code. `tools/coverage.ps1` marks closures in `functions.txt`. Coverage of the unit
  tests now: `src/union.rs` lines 93.3 % (1399 of 1500; a few lines more or less between runs),
  `src/journal.rs` 96.1 % (149 of 155).

#### Changed

- ISSUE-24 is Implemented again, not Verified: with the gate defaults (20 kills, 32 RK2 rounds)
  the suite misses two M1 fixes taken out one at a time (the `A` line before the copy-up under
  the old name in a rename, and the file ID check of the repair); 250 kills find both.
- ISSUE-31 is Verified: 8 paired speed rounds against the exe of 32b8acc gave median ratios of
  0.991 to 1.027 (goal 1.03) while other test runs used the machine. The same benchmark on a
  quiet machine gave 1.059 for the first stat of lower-only files in folders that the upper
  branch does not have, and 1.004 to 1.011 for repeated stat, missing names, open and read, and
  listing. The fix stays (it stops reads and changes of hidden lower files); the cost of the
  first stat is filed as ISSUE-32.
- Links: `@relation` markers that named requirements a test cannot prove (speed, memory, the
  command line, step order) were removed from unit tests. REQ-CRASH-05 is now also linked from
  `cli::tests::flags` and the CW checks that assert the exit code 99.
- Documents: the reason given for ISSUE-27 in the "not guaranteed" list was wrong (the delete
  does not always fail; see ISSUE-27). Further stale sentences were corrected (CW1 to CW17, the
  self-test claims, the coverage number of 71.7 %, the cost of the stream copy-up, the RK2
  rounds).

### A file in a higher branch hides the folder below its name (ISSUE-31)

#### Fixed

- ISSUE-31: a path below a name that a higher branch has as a file found the lower entry. With
  an upper file `x` and a lower `x\below.txt`, a program could stat, open and read
  `x\below.txt` through the mount, and copy it to a visible name. With an upper folder `y`, a
  file `y` in the first lower branch and `y\in-lo2.txt` in the second, the listing of `y` was
  empty, but an attribute change or a write of `y\in-lo2.txt` copied it into the upper branch,
  where it became visible. The lower branches were never changed. The earlier C++ program
  behaves the same way. Now the lookup and the listing follow one rule: a file in a branch
  hides that name in the branches below, and everything under it ("path not found", as on
  NTFS, two or more levels below the file; directly below it some calls give the WinFsp error
  267 or 123 where NTFS gives 3 or 267, see ISSUE-31). The new check runs only after a miss with "path not found" when a later branch has
  the name; its answers are cached like the listings.

#### Added

- Unit tests of ISSUE-31 in `src/union/logic_tests.rs` (5 tests and a property test: 50 random
  layouts of three branches from a fixed seed, `lookup`, `lookup_with_sd` and `list_dir`
  against a simple model); 109 unit tests in all.
- X10 in `extra_checks.py`: the same through a mount, and nothing is written to the upper
  branch. The build of commit 32b8acc fails it.

### Milestone M1: integration of ISSUE-17, ISSUE-23, ISSUE-24 and the re-check of ISSUE-29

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
  12); before, it missed 7 of 16. A later check took out 20 single protections and found that
  this self-test still missed 9 of them (see "Findings of the first M1 check round" above).

#### Changed

- RK2 also ends rounds at the three crash points of ISSUE-23 (16 points); `tools/test.ps1` runs 32
  rounds by default (each point twice). Against the
  exe with these points but without the ISSUE-23 fix, RK2 found 4 lost pending deletes in 32
  rounds. RK1 and RK2 are also linked to ISSUE-23.
- ISSUE-24 is Verified: with the ISSUE-23 fix, 6 runs of 250 kills (seeds 1001, 2002, 3003, 4111,
  5222, 6333) had 0 violations of any class, with ISSUE-23 counted as a violation (about 165 s per
  run). The suite `kill` with the gate defaults takes about 30 s.

#### Added

- ISSUE-17: 37 new unit tests of the union logic (`src/union/logic_tests.rs`: lookup, branch
  priority, whiteouts, opaque markers, copy-up, rename planning) on real branch folders, without
  WinFsp; 103 unit tests in all. `tools/coverage.ps1` measures the coverage of the unit tests
  (needs the rustup component `llvm-tools`): lines of `src/union.rs` 92.2 % (1281 of 1390) with
  these tests; `src/journal.rs` 96.5 % (this number counted its own test code then). Before these
  tests it was 71.7 %, measured on the code before ISSUE-23 (1245 lines).
- ISSUE-31 (filed): a lookup finds a lower entry below a name that a higher branch has as a file,
  although the listing does not show it. Found by a unit test of ISSUE-17; fixed later (see the
  ISSUE-31 section above).

### Milestone M1: a pending delete survives a kill while its entry moves (ISSUE-23)

#### Fixed

- ISSUE-23: a delete asked for with SetDelete while a handle stayed open could be lost after a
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
- Tests: 5 unit tests (the ISSUE-23 cases with 99 kills, the repair with more identities, the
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
rename looks up the node table once more. The copy-up of a named stream always looks up the node
table and takes the write lock of the main file's node, with or without a pending delete
(not measured on its own).

### Milestone M1, first part: crash consistency (ISSUE-01 to ISSUE-04)

When the WinUnionFs process is killed at any moment, the next mount shows, for each change, the
view before it or the view after it. It no longer shows hidden lower content or an entry under
two names, a delete through DeleteFile, RemoveDirectory or a delete disposition that returned
success stays done, and the mount never deletes something nobody deleted (on an NTFS upper
branch; see ISSUE-26). A power loss is not
covered (ISSUE-20). The rules, the crash-state table and the limits are in the section "Crash
consistency" of `docs/02_requirements.sdoc`.

#### Fixed

- ISSUE-01: a deleted folder created again (also as the target of a rename) could show its old
  lower content after a kill. The opaque marker is now written before the whiteout is removed.
- ISSUE-02: a lower-only file that was renamed could be visible under both names after a kill.
  The file is now copied up under its old name first, the old name gets its whiteout, and then
  one move gives it the new name.
- ISSUE-03: a merged folder that was renamed could show up under both names, and its deleted
  children could come back, after a kill. The whiteout of the old name is now written before the
  move, and the markers below are dropped after it.
- ISSUE-04: a delete that DeleteFile reported as done could be lost when the process died before
  its Cleanup ran (WinFsp completes that Cleanup without the file system). Each delete requested
  with SetDelete (DeleteFile, RemoveDirectory, a delete disposition set with
  SetFileInformationByHandle) is now recorded in a journal before the callback returns, and the
  next mount finishes every open request whose entry did not change.
- Two windows that no issue named: a rename of a file that is in upper and lower (the old
  lower text showed under the old name), and a case-only rename of a merged folder (deleted
  children came back). Both are closed by the same step order.

#### Delete-on-close

A handle opened with FILE_FLAG_DELETE_ON_CLOSE writes no delete intent, in no callback (Open,
Cleanup, Close). Its delete is done when the Cleanup with the delete flag has run, at the close
of the last handle of the file. A kill before that leaves the file in place with its content:
the old view. On Windows the name of such a file exists until the last handle closes, and plain
NTFS shows the same after a system crash at that moment. So the mount never deletes a file
because of a delete-on-close open (checks CW8, CW12, CW13, CW14). Accepted gap (ISSUE-21): a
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
  unit tests can prove requirements now (ISSUE-17). A Rust function with `#[test]` counts as a
  linked test also when its result is missing from the report (self-test
  `tools/strictdoc/test_progress_model.py`, run by `tools/check.ps1`).
- New requirements REQ-CRASH-01 to REQ-CRASH-06 and REQ-FMT-05; new issues ISSUE-20 (power
  loss), ISSUE-21 (deletes the journal does not cover, split from ISSUE-04) and ISSUE-22 (a
  case-only rename to the all-upper-case name does nothing; found while testing).

#### Changed

- CD1 now requires that a delete which returned success stays done after the new mount. Before,
  it accepted the deleted file coming back (that was ISSUE-04).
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

ISSUE-21 (stream deletes, and a kill between the CloseHandle of the last handle of a file whose
delete-on-close is pending and the end of the Cleanup that deletes it), ISSUE-23 (a pending delete whose entry is moved at the moment of the
kill; fixed later in M1, see above), ISSUE-24 (a stronger random-kill test), ISSUE-25 (journal writes under the node table
lock), ISSUE-26 (file IDs on non-NTFS upper branches), ISSUE-27 (creates in a folder with a
pending delete). ISSUE-28 (a delete-on-close intent without a Cleanup for every handle) is not
planned: delete-on-close writes no intent.

### Milestone M1, second part: the branch watchers survive errors and panics (ISSUE-05, ISSUE-10)

#### Fixed

- ISSUE-05: when ReadDirectoryChangesW failed with an error other than a buffer overflow, the
  watcher thread of that branch ended for good, and a branch whose watch could not start at
  mount got no watcher at all. Direct changes in that branch then showed only after the cache
  timeouts. Now the watcher writes a log line, drops the cached data, waits (100 ms, then twice
  as long each time, at most 5 s) and starts the watch again. When the watch runs again it
  writes a log line and drops the cached data once more, so the changes made in the meantime
  show. A stop during a wait ends the wait at once. A branch folder that is deleted and created
  again from outside is watched again within at most about 5 s after it exists again.
- ISSUE-10: a panic in a watcher thread ended that thread without a line in the log file. Now the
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

### Milestone M1: the full check passes while other programs read the repository (ISSUE-29)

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
- ISSUE-29 is Implemented, not Verified: the full check with a reader on the repository passed
  10 of 10 times only by hand.

### Milestone M1: a stronger random-kill test (ISSUE-24)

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
  the kill (ISSUE-21 (b) allowed); stream deletes are not done (ISSUE-21 (a)). It compares the
  read-only, hidden and system attributes and the last write time of files as well as names and
  content. Violations are classified (hidden, two-names, lost, issue23, missing, attrs, other,
  lower-changed) and print the seed, the kill number and the last operations of each thread.
  The result says how many kills ended a request in flight (RK1: 19 of 20 in a gate run; before:
  32 % of the kills).
- New: RK2, a fixed-seed part of the suite: rounds that end at the named crash points
  (`--test-crash-at`), with the operations that reach each point weighted more. Random kills hit
  the short windows of three M1 fixes too rarely; RK2 found every M1 fix taken out within 26
  rounds (teeth check in ISSUE-24, with the 13 crash points of that time). Since the integration
  with ISSUE-23 it runs 32 rounds: each of the 16 crash points twice. The suite `kill` takes
  about 30 s with its defaults.
- `tools/test.ps1`: `-KillPoints N` (RK2 rounds, default 32) and `-Issue23 violation|expected`;
  `tools/check.ps1`: `-Issue23`. A lost pending delete after a copy-up or rename of its entry
  (ISSUE-23) fails the suite by default.
- `mountctl.py`: `Mount.start(wait=False)` starts the process without waiting for the mount.

#### Found

- On the code before the ISSUE-23 fix RK1 found its cases: in 3 runs of 250 kills, 52 lost
  pending deletes, 44 after a write to a named stream of a lower-only file and 8 with a rename,
  attribute or time change in flight at the kill; no violation of another class. With the fix
  (section ISSUE-23 above) the suite passes with its default (see the integration section at the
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
  REQ-APP-10) and one issue (ISSUE-19).
- CI: WinFsp 2.2 installer with a SHA-256 check, and the StrictDoc export and progress check.
  Each command of the StrictDoc step is checked on its own, so a failed export is not hidden.

### Fixed

- `tools/test.ps1` has a time limit for each check script (`-TimeoutMinutes`, default 30). A
  check that hangs used to keep the suite and the mount forever. Now the script is ended, the
  suite gets an ERROR result, and the union is unmounted.
- `crash_delete.py` (CD1) writes a FAIL result when the file is gone after the remount, instead
  of stopping with a Python error. So the report says why the check failed.

## 0.1.0 - the baseline of 2026-12-03, never released

This was the state of the code when the repository started. It was never released as a
package; the first release is 0.2.0.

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
