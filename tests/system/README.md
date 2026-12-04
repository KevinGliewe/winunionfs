# System tests

These tests mount a real union and check it through the file system. `tools\test.ps1` runs them
(see the main README). The files here can also be run by hand against a union that is already
mounted.

| File | What it does |
|---|---|
| `make_fixture.py` | Makes the test fixture: `<work>\branches\{upper,lowerA,lowerB}` and `MANIFEST.json`. Priority: upper > lowerA > lowerB. |
| `union_battery.py` | The shared battery, 48 checks: I0, M1-M10 (merge), W1-W10 (write), D1-D5 (delete), L1-L6 (live branch changes), C1-C11 (compatibility), P1-P4 (speed against NTFS), I1. Copy from the lab; only docstrings with `@relation` markers were added, and W8 names the likely cause when its folder rename gets "access denied" (OPEN-29). |
| `extra_checks.py` | X1-X10: lookup cache, direct branch edits, mmap during copy-up, running exe, delete-on-close, case, nested rename, two mounts, clean lower branches, and (X10, OPEN-31) a file in a higher branch that hides a lower folder of its name: nothing below the file is found, listed, opened, changed or copied up. X7 names the likely cause of a refused folder rename (`hints.py`). |
| `rust_checks.py` | R1-R6: POSIX delete and rename, and the three findings of the C++ verifier. R6 renames a folder until 20 renames went through (limit 20 s) while 4 threads list and stat below it. |
| `crash_delete.py` | CD1: the process exits in the middle of a delete; after a new mount the lower text must not come back, and a delete that returned success stays done. |
| `crash_windows.py` | CW1-CW18: the process ends at a named crash point (`--test-crash-at`) inside a create, rename, copy-up or delete, or is killed by PID (CW10, CW12); a new mount must show the view from before or after the operation. CW8, CW12, CW13 and CW14 check the rule for FILE_FLAG_DELETE_ON_CLOSE (a handle with this flag writes no delete intent; its delete is done when its Cleanup has run). CW8: a kill in that Cleanup before the delete starts leaves the old view (files and empty folders in upper, in lower and in both; CloseHandle returned success); a kill after the whiteout leaves the old view for an entry in both branches and the new view for a lower-only entry. CW12: the handle closes while a second handle stays open, then a hard kill; the new mount shows the old view exactly (also after a write through the second handle), twice; without a kill the file is gone when the second handle closes. CW13: an open that WinFsp refuses (sharing violation), then the process ends in its Close; nothing is deleted. CW14: 12 file sequences (refused, only handle, with a second handle; with and without a write; upper and lower file) and 2 folder deletes leave no line in the journal. CW15-CW17 (OPEN-23): a delete is pending (SetDelete(true), the handle stays open) while the entry is copied up (CW15: a write to a lower file, an attribute change of a lower folder; CW16: a write to a named stream of a lower file, opened before the delete) or renamed through that handle (CW17: lower file, upper file, lower folder); the process ends at a crash point of that change (CW16 also a hard kill after the write); the next mount must have finished the delete, and must delete nothing when the delete was taken back before or the entry was replaced by hand after the kill. CW18: `--test-crash-at NAME#N` with N = 2 and 3; the first N-1 creates return while the process runs, the N-th ends it with exit code 99, and the next mount shows the first N-1 files. Makes its own branches and mounts itself. |
| `random_kill.py` | RK1 and RK2 (OPEN-24): 4 worker threads (`--threads`), each in its own zone folder, make random changes: creates, appends, deletes, renames and replaces, folder creates, deletes (also of folders that hold markers), renames (also onto a deleted lower folder, and case-only), truncates and attribute and time changes (lower-only files first), SetDelete(true) on a handle that stays open (then maybe a write, truncate, attribute or time change, renames, or a write to a named stream of a lower file, through that handle; maybe SetDelete(false)), FILE_FLAG_DELETE_ON_CLOSE as the only handle and behind a second handle, and handles without FILE_SHARE_DELETE (the delete, delete-on-close open or rename must be refused). RK1 (`--kills N`, default 20) kills the process at random moments (TerminateProcess by the PID the script started); RK2 (`--point-rounds N`, `--point-seed S`; `tools\test.ps1` runs 32 rounds with point seed 1, each of the 16 crash points twice) mounts with `--test-crash-at NAME#N` and lets the workers run until the process ends there. Before some rounds the script also kills the process during the mount-time repair. Each new mount is compared with a model of names, content, file attributes (read-only, hidden, system) and last write times; the model follows the lists "guaranteed" and "not guaranteed" of the section "Crash consistency". Violation classes: hidden, two-names, lost, open23, missing, attrs, other, lower-changed. A lost pending delete after a copy-up or rename of its entry is the class `open23` (OPEN-23); `--open23 expected` reports it without a failure (default: it fails). A part also fails on an error before a kill (a change that failed while the process was alive, for example a rename that was refused, or a delete that was not refused when it had to be). In the RK2 rounds at `copyup.after-move` only pending-delete sessions copy files up, so the point ends the copy-up of an entry whose delete is pending. A violation prints the seed, the kill number and the last operations of each thread. Fresh branches every 5 rounds (`--epoch`). The result also says how many kills ended a request in flight. |
| `watch_faults.py` | WF1-WF6: the branch watchers survive faults. The test option `--test-fault` makes a watch request fail, a watch fail to start, or a watcher thread panic; WF4 deletes a branch folder and creates it again. The log must show the failure and the new start, and direct branch changes must show in the union (like L1-L5). WF6 checks `--no-watch`. Makes its own branches and mounts itself. |
| `format_crosscheck.py` | FX1-FX3: the same branches mounted with this program and with the earlier C++ program, one after the other; FX3 checks that the delete-intent journal does not disturb the C++ program. Needs the C++ exe (`--cpp-exe`); not part of `-Suite all`. |
| `disturb.py` | A stand-in for the programs that read a folder tree while tests run (an editor's file watcher, an indexer, the docs server). It walks the trees in a loop and reacts to change notifications; it opens each folder and file it sees for `--hold-ms` (default 20 ms), sharing read, write and delete, and changes nothing. `--mode walk|watch|both`, `--skip`, `--follow-mounts`, `--seconds`, `--stats`. Measured on 2026-12-03 with the run folders still in `.work\runs`: the watch part made X7, CW6 and the battery checks W6-W8 fail; the walk alone did not. |
| `disturb_checks.py` | DS1 (suite `disturb`, OPEN-29): starts `disturb.py` on the repository folder, makes its own branches in the test place, mounts itself and renames 40 merged folders (lower tree of 4 files, one upper file each). No rename may be refused. With the branches inside the repository (`tools\test.ps1 -AllowTestRootInRepo`, test of the test only) 10 to 12 of the 40 renames were refused in 3 runs. With the branches outside, the disturber sees none of their files, so DS1 shows that the layout keeps it away, not more. The script puts itself in a job object (kill on close) before it starts the disturber and the union, so both end with the script, also when the mount fails or the script is killed at any moment (`tools\selftest.ps1` P7 and P9). `--work` must be new, empty or made by DS1 (marker `.ds1-work`). |
| `hints.py` | The one-sentence likely cause that X7, W8 and DS1 add to an "access denied" (error 5) of a folder rename, and the wider "possible cause" that the CW checks add to an "access denied" of any operation. |
| `mountctl.py` | Starts, stops and kills `winunionfs.exe` for the scripts above that mount themselves, always by the PID it started. |
| `remount.ps1` | Unmounts and mounts again with the same parameters. Battery check D5 calls it. |
| `results.py` | Turns the output of a suite into `<suite>.json` and `<suite>.junit.xml`, and writes the StrictDoc test reports (see below). |
| `expected-failures.txt` | The list of checks that are known to fail (only C8). |

A "fresh fixture" matters: the W, D and L checks change the branches, and I0 fails when the
fixture is not new.

`tools\test.ps1` puts the run folders (branches, folder mount points, mount logs) in the test
place outside the repository: `<temp folder>\winunionfs-tests\<suite>` unless `-TestRoot` or
`WINUNIONFS_TEST_ROOT` names another folder. A place inside the repository is refused (OPEN-29):
an editor or an indexer that reads the repository opens the new files of the tests, and a
handle below a folder makes its rename fail with "access denied". Results stay in
`.work\results` and `docs\test-reports`. The place and each run folder carry a marker file, and a
run folder is removed only with its marker; one test run at a time per place (see the section
"Test" of the main README and `tools\selftest.ps1`).

## Run by hand

Keep the branches outside the repository here too:

```powershell
$w = Join-Path ([IO.Path]::GetTempPath()) 'winunionfs-manual'
python tests\system\make_fixture.py $w --force
pwsh -NoProfile -File tools\mount.ps1 -Drive T -Upper "$w\branches\upper" -Lower "$w\branches\lowerA,$w\branches\lowerB" -StateDir "$w\state"
python -I -X utf8 tests\system\rust_checks.py T:\ $w
pwsh -NoProfile -File tools\unmount.ps1 -StateDir "$w\state"
```

The battery takes its paths as options:

```powershell
python -I -X utf8 tests\system\union_battery.py --union T:\ --lab $w --label manual --out "$w\battery.json" --upper "$w\branches\upper"
```

Without `--remount-cmd`, check D5 is SKIP.

## Result format

`results.py` writes one JSON file per suite:

```json
{"suite": "battery", "summary": {"total": 48, "PASS": 47, "FAIL": 1, "SKIP": 0, "ERROR": 0, "TIMEOUT": 0,
 "expected_failures": 1, "unexpected_failures": 0},
 "unexpected_failures": [], "unexpected_passes": [],
 "checks": [{"id": "C8", "title": "...", "status": "FAIL", "detail": "...", "seconds": 0.11, "expected_failure": true}]}
```

A check fails when its status is FAIL, ERROR or TIMEOUT. In the JUnit file an expected failure is
written as "skipped", so CI tools do not count it as a failure.

## Links to the requirements

Each check function has a docstring with an `@relation(REQ-..., scope=function)` marker that
names the requirements it proves (in `docs\02_requirements.sdoc`). A check with no marker (I0,
C8, P1-P4) proves no requirement.

After the mount suites, `tools\test.ps1` calls `results.py pytest`. It writes one JUnit file per
test module into `docs\test-reports\`: `battery`, `extra`, `rust`, `crash`, `crashwin`, `kill`,
`watchfault`, `disturb` and `crosscheck` `.pytest.junit.xml`. The unit suite writes `unit.nextest.junit.xml` (see
`results.py nextest`): the results of `cargo test` in the layout of cargo-nextest, so that the
`@relation` markers of the Rust unit tests count too. StrictDoc reads these files in its "pytest" format: `classname` is the module
path (for example `tests.system.union_battery`) and `name` is the function (for example `t_m1`).
The battery report joins the drive run and the folder run of the same call; a function fails
there when it failed on either mount. StrictDoc stops on an `<error>` element, so ERROR and
TIMEOUT are written as `<failure>`; an expected failure is `<skipped>`.
